#!/usr/bin/env bash
# Keeps a separate identity (git, SSH, gh, Claude Code) for every checkout under one directory, so
# nothing from it reaches the personal setup and nothing personal reaches it.
#
# A profile is ~/.config/system/profiles/<name>.env on each machine (or PROFILE_FILE). It holds no
# secrets, but its values never belong in this public repo:
#   PROFILE=work                  # names the files and the SSH alias github-work
#   PROFILE_ROOT="$HOME/code/work"
#   GIT_NAME="..."  GIT_EMAIL="..."
#   GITHUB_LOGIN="..."            # the profile's GitHub account
#   GITHUB_OWNERS="Org org"       # owners whose github.com remotes use the profile's key (case-sensitive)
#   OP_ACCOUNT="my.1password.com" # the 1Password account holding OP_SSH_REF
#   OP_SSH_REF="op://Work/github ssh"   # optional SSH Key item; keep it out of vaults shared with a team
#   CLAUDE_ALLOW_MCP=""           # user-scope MCP servers allowed under the root (e.g. "mochi")
#   CLAUDE_ENABLE_MCPJSON=""      # the only servers from the checkouts' own .mcp.json to enable, e.g. "linear sentry"
#
#   profile.sh apply|check|remove
#
# With OP_SSH_REF the private key stays in 1Password: on macOS the 1Password agent serves it, on Linux it
# is read with the profile's own service account token (~/.config/op/<profile>-service-account-token).
# Without it, the machine gets its own key. Either way, apply adds the public key to GITHUB_LOGIN's
# account through the profile's gh login.
set -euo pipefail

MODE="${1:-check}"
PROFILES_DIR="$HOME/.config/system/profiles"
LOCAL_SETTINGS=".claude/settings.local.json"
OS="$(uname)"

log() { printf '%s\n' "$*" >&2; }
die() { log "error: $*"; exit 1; }
failures=0
pass() { log "  [PASS] $*"; }
fail() { log "  [FAIL] $*"; failures=$((failures + 1)); }

command -v jq > /dev/null || die "jq is required"

profile_files() {
  if [ -n "${PROFILE_FILE:-}" ]; then printf '%s\n' "$PROFILE_FILE"; return; fi
  for f in "$PROFILES_DIR"/*.env; do [ -f "$f" ] && printf '%s\n' "$f"; done
  return 0
}

load() {
  unset PROFILE PROFILE_ROOT GIT_NAME GIT_EMAIL GITHUB_LOGIN GITHUB_OWNERS OP_ACCOUNT OP_SSH_REF CLAUDE_ALLOW_MCP CLAUDE_ENABLE_MCPJSON
  # shellcheck disable=SC1090
  . "$1"
  for v in PROFILE PROFILE_ROOT GIT_NAME GIT_EMAIL GITHUB_LOGIN GITHUB_OWNERS; do
    [ -n "${!v:-}" ] || die "$1 does not set $v"
  done
  PROFILE_ROOT="${PROFILE_ROOT%/}"
  OP_ACCOUNT="${OP_ACCOUNT:-my.1password.com}"
  OP_SSH_REF="${OP_SSH_REF:-}"
  OP_SSH_REF="${OP_SSH_REF%/}"
  CLAUDE_ALLOW_MCP="${CLAUDE_ALLOW_MCP:-}"
  CLAUDE_ENABLE_MCPJSON="${CLAUDE_ENABLE_MCPJSON:-}"
  ALIAS="github-$PROFILE"
  SSH_CONF="$HOME/.ssh/config.d/profile-$PROFILE.conf"
  GIT_CONF="$HOME/.config/git/profile-$PROFILE.gitconfig"
  GH_DIR="$HOME/.config/gh-$PROFILE"
  # Its own flow home, so the personal vaults, workspaces and run history don't exist there
  FLOW_HOME_ENV="$(jq -nc --arg p "$PROFILE" --arg h "$HOME" '{
    FLOW_CONFIG_DIR: "\($h)/.config/flow-\($p)", FLOW_CACHE_DIR: "\($h)/.cache/flow-\($p)",
    FLOW_STATE_DIR: "\($h)/.local/state/flow-\($p)", MOCHI_CONFIG_DIR: "\($h)/.config/mochi-\($p)"}')"
  # Personal credentials on disk that the profile's sessions have no reason to read
  PERSONAL_FILE_DENY='["Read(~/.config/op/**)","Read(~/.ssh/id_*)"]'
  OP_TOKEN_FILE="$HOME/.config/op/$PROFILE-service-account-token"
  STATE="$PROFILES_DIR/$PROFILE.state.json"
  # On macOS the 1Password agent holds the private half, so ssh is pointed at the public one
  if [ "$OS" = Darwin ] && [ -n "$OP_SSH_REF" ]; then KEY="$HOME/.ssh/$PROFILE-github.pub"; else KEY="$HOME/.ssh/$PROFILE-github"; fi
  PUB="${KEY%.pub}.pub"
}

# 1Password as the profile: on Linux only its service account, never the personal one from the environment
op_profile() {
  if [ "$OS" = Darwin ]; then
    env -u OP_SERVICE_ACCOUNT_TOKEN op --account "$OP_ACCOUNT" "$@"
  else
    [ -s "$OP_TOKEN_FILE" ] || return 1
    OP_SERVICE_ACCOUNT_TOKEN="$(cat "$OP_TOKEN_FILE")" op "$@"
  fi
}

# Main checkouts under the root; their worktrees read the same local settings
checkouts() {
  [ -d "$PROFILE_ROOT" ] || return 0
  find "$PROFILE_ROOT" -mindepth 1 -maxdepth 3 -type d -name .git -not -path '*/node_modules/*' 2> /dev/null \
    | sed 's|/\.git$||' | sort
}

# The name Claude Code gives a server's tools: mcp__<name with anything but [A-Za-z0-9_-] as _>
tool_prefix() { printf 'mcp__%s' "$(printf '%s' "$1" | sed 's/[^A-Za-z0-9_-]/_/g')"; }

# MCP servers Claude Code loads in a checkout, minus the allowed ones and the repo's own: its .mcp.json and
# the plugins its committed settings enable
foreign_servers() {
  local own plugins
  own="$(jq -r '.mcpServers // {} | keys[]' "$1/.mcp.json" 2> /dev/null || true)"
  plugins="$(jq -r '.enabledPlugins // {} | to_entries[] | select(.value) | .key | split("@")[0]' "$1/.claude/settings.json" 2> /dev/null || true)"
  (cd "$1" && claude mcp list 2> /dev/null) | sed -n 's/^\([^ ].*\): .* - .*$/\1/p' | while read -r name; do
    grep -qxF "$name" <<< "$own" && continue
    case "$name" in plugin:*:*) p="${name#plugin:}"; grep -qxF "${p%%:*}" <<< "$plugins" && continue ;; esac
    for allowed in $CLAUDE_ALLOW_MCP; do [ "$name" = "$allowed" ] && continue 2; done
    printf '%s\n' "$name"
  done
}

# ---- SSH ----

apply_ssh() {
  mkdir -p "$HOME/.ssh/config.d"
  chmod 700 "$HOME/.ssh" "$HOME/.ssh/config.d"
  if [ ! -s "$KEY" ]; then
    if [ -z "$OP_SSH_REF" ]; then
      ssh-keygen -q -t ed25519 -C "$GIT_EMAIL $(hostname -s)" -f "$KEY" -N ""
      log "  ssh: generated $KEY for this machine"
    elif [ "$OS" = Darwin ]; then
      op_profile read "$OP_SSH_REF/public key" > "$KEY.tmp" && mv "$KEY.tmp" "$KEY" \
        || { rm -f "$KEY.tmp"; log "  [NEXT] put the SSH key in 1Password at $OP_SSH_REF, then re-run"; }
    elif [ -s "$OP_TOKEN_FILE" ]; then
      (umask 077; op_profile read "$OP_SSH_REF/private key?ssh-format=openssh" > "$KEY.tmp") \
        && mv "$KEY.tmp" "$KEY" && ssh-keygen -y -f "$KEY" > "$KEY.pub" \
        || { rm -f "$KEY.tmp"; log "  [NEXT] could not read $OP_SSH_REF with the $PROFILE service account"; }
    else
      log "  [NEXT] save the $PROFILE 1Password service account token to $OP_TOKEN_FILE (mode 600), then re-run"
    fi
  fi
  # HostKeyAlias reuses github.com's known_hosts entry. On macOS the agent serves the key named by its public half.
  cat > "$SSH_CONF" << EOF
# Generated by system/tools/profiles/profile.sh for the $PROFILE profile. Do not edit.
Host $ALIAS
    HostName github.com
    HostKeyAlias github.com
    User git
    IdentityFile $KEY
    IdentitiesOnly yes
EOF
  chmod 600 "$SSH_CONF"
  ensure_include "Include ~/.ssh/config.d/profile-*.conf"
  log "  ssh: $ALIAS uses $KEY only"
}

ensure_include() {
  local config="$HOME/.ssh/config" backup
  touch "$config"
  grep -qxF "$1" "$config" && return 0
  backup="$config.bak-$(date +%Y%m%d-%H%M%S)"
  cp -p "$config" "$backup"
  # Must come first: ssh treats anything after a Host line as part of that block
  { echo "$1"; cat "$backup"; } > "$config"
  chmod 600 "$config"
}

# ---- Git ----

apply_git() {
  local owner
  mkdir -p "$(dirname "$GIT_CONF")"
  {
    echo "# Generated by system/tools/profiles/profile.sh for the $PROFILE profile. Do not edit."
    printf '[user]\n\tname = %s\n\temail = %s\n' "$GIT_NAME" "$GIT_EMAIL"
    printf '[github]\n\tuser = %s\n' "$GITHUB_LOGIN"
    # An empty helper clears the personal ones, so no personal token is offered under the root
    printf '[credential]\n\thelper =\n'
    for owner in $GITHUB_OWNERS; do
      # Longer than the global github.com rewrites, so these win
      printf '[url "%s:%s/"]\n' "$ALIAS" "$owner"
      printf '\tinsteadOf = https://github.com/%s/\n\tinsteadOf = git@github.com:%s/\n\tinsteadOf = ssh://git@github.com/%s/\n' \
        "$owner" "$owner" "$owner"
    done
  } > "$GIT_CONF"
  git config --global "includeIf.gitdir:$PROFILE_ROOT/.path" "$GIT_CONF"
  log "  git: $GIT_EMAIL under $PROFILE_ROOT/"
}

# ---- gh and the shell ----

apply_gh() {
  mkdir -p "$GH_DIR"
  chmod 700 "$GH_DIR"
  [ -f "$GH_DIR/config.yml" ] || printf 'version: 1\ngit_protocol: ssh\n' > "$GH_DIR/config.yml"
  local who
  if ! who="$(GH_CONFIG_DIR="$GH_DIR" gh api user -q .login 2> /dev/null)"; then
    log "  [NEXT] GH_CONFIG_DIR=$GH_DIR gh auth login -h github.com -p ssh -w -s admin:public_key   (as $GITHUB_LOGIN; skip the SSH key upload), then re-run"
    return
  fi
  [ "$who" = "$GITHUB_LOGIN" ] || { log "  [NEXT] $GH_DIR is logged in as $who, not $GITHUB_LOGIN; log in again"; return; }
  log "  gh: logged in as $who under $GH_DIR"
  register_key
}

# Adds the profile's public key to its GitHub account unless it is already there
register_key() {
  local keys
  [ -s "$PUB" ] || return 0
  if ! keys="$(GH_CONFIG_DIR="$GH_DIR" gh api user/keys -q '.[].key' 2> /dev/null)"; then
    log "  [NEXT] GH_CONFIG_DIR=$GH_DIR gh auth refresh -h github.com -s admin:public_key, then re-run"
    return
  fi
  if grep -qxF "$(cut -d' ' -f1,2 "$PUB")" <<< "$keys"; then
    log "  gh: $PUB is on $GITHUB_LOGIN's account"
  elif GH_CONFIG_DIR="$GH_DIR" gh ssh-key add "$PUB" --title "$PROFILE $(hostname -s)" > /dev/null; then
    log "  gh: added $PUB to $GITHUB_LOGIN's account"
  else
    log "  [NEXT] could not add $PUB to $GITHUB_LOGIN's account"
  fi
}

# One hook file for every profile, sourced by .zshrc
write_shell_hook() {
  local out="$HOME/.zsh/profiles.zsh" f
  mkdir -p "$HOME/.zsh"
  {
    echo "# Generated by system/tools/profiles/profile.sh. Do not edit."
    echo "_profile_env() {"
    echo '  case "$PWD/" in'
    while read -r f; do
      [ -n "$f" ] || continue
      (load "$f"; printf '    "%s/"*) export GH_CONFIG_DIR="%s" %s ;;\n' "$PROFILE_ROOT" "$GH_DIR" \
        "$(jq -r 'to_entries | map("\(.key)=\"\(.value)\"") | join(" ")' <<< "$FLOW_HOME_ENV")")
    done <<< "$(profile_files)"
    echo '    *) [[ "${GH_CONFIG_DIR:-}" == "$HOME"/.config/gh-* ]] && unset GH_CONFIG_DIR'
    echo '       [[ "${FLOW_CONFIG_DIR:-}" == "$HOME"/.config/flow-* ]] && unset FLOW_CONFIG_DIR FLOW_CACHE_DIR FLOW_STATE_DIR MOCHI_CONFIG_DIR ;;'
    echo "  esac"
    echo "}"
    echo "autoload -Uz add-zsh-hook"
    echo "add-zsh-hook chpwd _profile_env"
    echo "_profile_env"
  } > "$out"
}

# ---- Claude Code ----

apply_claude() {
  local checkout settings deny name exclude added='[]'
  command -v claude > /dev/null || { log "  claude: not installed; skipping"; return; }
  while read -r checkout; do
    [ -n "$checkout" ] || continue
    settings="$checkout/$LOCAL_SETTINGS"
    if ! git -C "$checkout" check-ignore -q "$LOCAL_SETTINGS"; then
      exclude="$(git -C "$checkout" rev-parse --path-format=absolute --git-path info/exclude)"
      mkdir -p "$(dirname "$exclude")"
      echo "/$LOCAL_SETTINGS" >> "$exclude"
    fi
    mkdir -p "$checkout/.claude"
    [ -f "$settings" ] || echo '{}' > "$settings"
    # Connectors first, so the server list below is only what is left to deny
    # With an enable list, the checkout's other .mcp.json servers are disabled, so a trust prompt can't approve them
    # git's ssh offers only the profile key, so the personal key on disk or in the agent can't reach personal repos
    jq --arg gh "$GH_DIR" --arg on "$CLAUDE_ENABLE_MCPJSON" --arg gitssh "ssh -o IdentitiesOnly=yes -o IdentityFile=$KEY" \
      --argjson flow "$FLOW_HOME_ENV" \
      --argjson own "$(jq -c '.mcpServers // {} | keys' "$checkout/.mcp.json" 2> /dev/null || echo '[]')" '.disableClaudeAiConnectors = true
      | .env = ((.env // {}) + {GH_CONFIG_DIR: $gh, OP_SERVICE_ACCOUNT_TOKEN: "", GIT_SSH_COMMAND: $gitssh} + $flow)
      | .enabledMcpjsonServers = (((.enabledMcpjsonServers // []) + ($on | split(" ") | map(select(. != "")))) | unique)
      | if $on == "" then . else
          .disabledMcpjsonServers = (((.disabledMcpjsonServers // []) + ($own - ($on | split(" ")))) | unique) end' \
      "$settings" > "$settings.tmp" && mv "$settings.tmp" "$settings"
    deny="$PERSONAL_FILE_DENY"
    while read -r name; do
      [ -n "$name" ] && deny="$(jq -c --arg r "$(tool_prefix "$name")" '. + [$r]' <<< "$deny")"
    done <<< "$(foreign_servers "$checkout")"
    jq --argjson d "$deny" '.permissions.deny = (((.permissions.deny // []) + $d) | unique)' \
      "$settings" > "$settings.tmp" && mv "$settings.tmp" "$settings"
    added="$(jq -c --argjson d "$deny" '(. + $d) | unique' <<< "$added")"
    log "  claude: $checkout (connectors off, $(($(jq length <<< "$deny") - $(jq length <<< "$PERSONAL_FILE_DENY"))) personal MCP servers and the personal key files denied, own flow home)"
  done <<< "$(checkouts)"
  mkdir -p "$(dirname "$STATE")"
  jq -n --argjson deny "$added" '{deny: $deny}' > "$STATE"
}

# ---- Modes ----

apply() {
  log "$PROFILE ($PROFILE_ROOT)"
  mkdir -p "$PROFILE_ROOT"
  apply_ssh
  apply_git
  apply_gh
  jq -r '.[]' <<< "$FLOW_HOME_ENV" | while read -r d; do mkdir -p "$d"; done
  log "  flow: own home under $(jq -r .FLOW_CONFIG_DIR <<< "$FLOW_HOME_ENV") and its cache/state siblings"
  apply_claude
}

check() {
  local out who checkout name probe settings
  log "$PROFILE ($PROFILE_ROOT)"
  if out="$(ssh -T -o BatchMode=yes -o ConnectTimeout=8 "git@$ALIAS" 2>&1)"; [[ "$out" == "Hi $GITHUB_LOGIN!"* ]]; then
    pass "ssh $ALIAS authenticates as $GITHUB_LOGIN"
  else
    fail "ssh $ALIAS: $(printf '%s' "${out:-no answer}" | head -1)"
  fi
  who="$(git config --global github.user || true)"
  if [ -n "$who" ]; then
    out="$(ssh -T -o BatchMode=yes -o ConnectTimeout=8 git@github.com 2>&1 || true)"
    [[ "$out" == "Hi $who!"* ]] && pass "ssh github.com still authenticates as $who" || fail "ssh github.com: ${out:-no answer} (expected $who)"
  fi

  probe="$(mktemp -d "$PROFILE_ROOT/.profile-check.XXXXXX")"
  git -C "$probe" init -q
  [ "$(git -C "$probe" config user.email)" = "$GIT_EMAIL" ] && pass "git email under the root is $GIT_EMAIL" || fail "git email under the root is $(git -C "$probe" config user.email)"
  # Ask for a github.com credential the way git would; any answer means a personal token is reachable
  if printf 'protocol=https\nhost=github.com\n\n' | GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=/bin/false SSH_ASKPASS=/bin/false \
    git -C "$probe" credential fill 2> /dev/null | grep -q '^password='; then
    fail "a github.com credential is available under the root"
  else
    pass "no github.com credential under the root"
  fi
  for owner in $GITHUB_OWNERS; do
    out="$(git -C "$probe" ls-remote --get-url "https://github.com/$owner/x.git")"
    [ "$out" = "$ALIAS:$owner/x.git" ] && pass "github.com/$owner remotes use $ALIAS" || fail "github.com/$owner/x resolves to $out"
  done
  rm -rf "$probe"
  [ "$(git -C "$HOME" config user.email)" != "$GIT_EMAIL" ] && pass "git email outside the root is personal" || fail "the profile's email applies outside the root"

  if out="$(GH_CONFIG_DIR="$GH_DIR" gh api user -q .login 2>&1)" && [ "$out" = "$GITHUB_LOGIN" ]; then
    pass "gh under the root is $GITHUB_LOGIN"
  else
    fail "gh under the root: $(printf '%s' "$out" | head -1)"
  fi

  if command -v flow > /dev/null; then
    local personal seen leaked
    personal="$(env -u FLOW_CONFIG_DIR -u FLOW_CACHE_DIR -u FLOW_STATE_DIR flow vault list -o json 2> /dev/null | jq -r '.vaults[].name' || true)"
    # shellcheck disable=SC2046
    seen="$(env $(jq -r 'to_entries[] | "\(.key)=\(.value)"' <<< "$FLOW_HOME_ENV") flow vault list -o json 2> /dev/null | jq -r '.vaults[].name' || true)"
    leaked="$(comm -12 <(sort <<< "$personal") <(sort <<< "$seen") | grep . | paste -sd' ' || true)"
    [ -z "$leaked" ] && pass "flow in the profile's home sees none of the default home's vaults" || fail "flow in the profile's home sees vaults: $leaked"
  fi

  command -v claude > /dev/null || return 0
  while read -r checkout; do
    [ -n "$checkout" ] || continue
    settings="$checkout/$LOCAL_SETTINGS"
    jq -e '.disableClaudeAiConnectors == true' "$settings" > /dev/null 2>&1 \
      && pass "claude.ai connectors off in $checkout" || fail "claude.ai connectors are on in $checkout"
    jq -e --argjson f "$FLOW_HOME_ENV" --argjson d "$PERSONAL_FILE_DENY" '(.env // {}) as $e | (.permissions.deny // []) as $p
      | ($f | to_entries | all($e[.key] == .value)) and ($d | all(. as $r | $p | index($r)))' "$settings" > /dev/null 2>&1 \
      && pass "$checkout sessions use the profile's flow home and can't read the personal key files" \
      || fail "$checkout sessions miss the profile's flow home or the key-file deny rules (run apply)"
    out="$(jq -r '.env.GIT_SSH_COMMAND // ""' "$settings" 2> /dev/null)"
    if [ -z "$out" ]; then
      fail "git ssh in $checkout sessions isn't limited to the $PROFILE key (run apply)"
    elif probe="$($out -T -o BatchMode=yes -o ConnectTimeout=8 git@github.com 2>&1)"; [[ "$probe" == "Hi $GITHUB_LOGIN!"* ]]; then
      pass "git ssh in $checkout sessions authenticates only as $GITHUB_LOGIN"
    else
      fail "git ssh in $checkout sessions: $(printf '%s' "${probe:-no answer}" | head -1)"
    fi
    while read -r name; do
      [ -n "$name" ] || continue
      jq -e --arg r "$(tool_prefix "$name")" '(.permissions.deny // []) | index($r)' "$settings" > /dev/null 2>&1 \
        || fail "personal MCP server '$name' is usable in $checkout (run apply)"
    done <<< "$(foreign_servers "$checkout")"
  done <<< "$(checkouts)"
}

remove() {
  local checkout settings deny
  log "$PROFILE ($PROFILE_ROOT)"
  deny="$(jq -c '.deny // []' "$STATE" 2> /dev/null || echo '[]')"
  while read -r checkout; do
    [ -n "$checkout" ] && [ -f "$checkout/$LOCAL_SETTINGS" ] || continue
    settings="$checkout/$LOCAL_SETTINGS"
    jq --argjson d "$deny" 'del(.disableClaudeAiConnectors) | del(.env.GH_CONFIG_DIR, .env.OP_SERVICE_ACCOUNT_TOKEN, .env.GIT_SSH_COMMAND,
        .env.FLOW_CONFIG_DIR, .env.FLOW_CACHE_DIR, .env.FLOW_STATE_DIR, .env.MOCHI_CONFIG_DIR)
      | .permissions.deny = ((.permissions.deny // []) - $d)' "$settings" > "$settings.tmp" && mv "$settings.tmp" "$settings"
  done <<< "$(checkouts)"
  git config --global --remove-section "includeIf.gitdir:$PROFILE_ROOT/" 2> /dev/null || true
  rm -f "$GIT_CONF" "$SSH_CONF" "$STATE" "$HOME/.zsh/profiles.zsh"
  # A copy from 1Password can be fetched again; a machine's own key is the only copy
  [ -z "$OP_SSH_REF" ] || rm -f "$KEY" "$PUB"
  log "  removed; $GH_DIR, the profile's flow home, $OP_TOKEN_FILE, $PROFILE_ROOT and any machine key are left in place"
}

case "$MODE" in apply | check | remove) ;; *) die "unknown mode: $MODE (apply|check|remove)" ;; esac
found=0
while read -r f; do
  [ -n "$f" ] || continue
  load "$f"
  "$MODE"
  found=1
done <<< "$(profile_files)"
[ "$found" = 1 ] || log "No profiles in $PROFILES_DIR (or PROFILE_FILE)"
[ "$MODE" = apply ] && write_shell_hook
[ "$failures" = 0 ] || { log "$failures check(s) failed"; exit 1; }
