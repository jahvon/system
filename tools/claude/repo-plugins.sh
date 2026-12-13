#!/usr/bin/env bash
# Scope a workspace's Claude Code plugin to the checkouts of the repos it targets.
#
# A registered flow workspace opts in with .claude-plugin/marketplace.json plus
# .claude-plugin/repo-scope.json:
#   {"repos": ["github.com/org/repo"], "skillOverrides": {"repo-skill": "off"}}
# Each clone of a listed repo (and each of its worktrees) gets the workspace's plugins installed at
# local scope and the skill overrides merged into its gitignored .claude/settings.local.json, so
# nothing reaches other repos or the user scope.
#
#   repo-plugins.sh apply|check|remove
#
# Env: WORKTREE_ROOTS (colon-separated roots to find clones), CHECKOUT (only this checkout path)
set -euo pipefail

WORKTREE_ROOTS="${WORKTREE_ROOTS:-$HOME/workspaces:$HOME/dev}"
LOCAL_SETTINGS=".claude/settings.local.json"
MODE="${1:-check}"

log() { printf '%s\n' "$*" >&2; }
die() { log "error: $*"; exit 1; }

command -v jq > /dev/null || die "jq is required"
command -v claude > /dev/null || { log "Claude Code is not installed here; nothing to scope"; exit 0; }
FLOW="$(command -v mochi || command -v flow)" || die "flow or mochi is required"

# github.com/org/repo from any https, ssh or scp-style remote
normalize() { sed -E 's#^[a-z+]+://##; s#^[^@/]+@##; s#:#/#; s#\.git$##; s#/$##' <<< "$1"; }

# Workspaces that ship a scoped plugin
scoped_workspaces() {
  "$FLOW" workspace list -o json 2> /dev/null | jq -r '(.workspaces // .)[].path' | while read -r ws; do
    [ -f "$ws/.claude-plugin/marketplace.json" ] && [ -f "$ws/.claude-plugin/repo-scope.json" ] && printf '%s\n' "$ws"
  done
}

# Clones under the roots, then every worktree of each
checkouts() {
  local roots=() root existing=() repo
  IFS=: read -ra roots <<< "$WORKTREE_ROOTS"
  for root in "${roots[@]}"; do [ -d "$root" ] && existing+=("$root"); done
  [ ${#existing[@]} -gt 0 ] || return 0
  find "${existing[@]}" -mindepth 2 -maxdepth 4 -type d -name .git -not -path '*/node_modules/*' 2> /dev/null \
    | sed 's|/\.git$||' | while read -r repo; do
      git -C "$repo" worktree list --porcelain | sed -n 's/^worktree //p'
    done | sort -u
}

# Writes JSON to stdout: settings with this scope's overrides added (or removed)
edit_overrides() {
  local settings="$1" overrides="$2" op="$3"
  jq --argjson o "$overrides" --arg op "$op" '
    if $op == "add" then .skillOverrides = ((.skillOverrides // {}) + $o)
    else .skillOverrides = ((.skillOverrides // {}) | with_entries(select(.key as $k | $o | has($k) | not))) end' \
    "$settings"
}

drift=0
process() {
  local ws="$1" checkout="$2" market plugins overrides settings ok=true p
  market="$(jq -r .name "$ws/.claude-plugin/marketplace.json")"
  plugins="$(jq -r '.plugins[].name' "$ws/.claude-plugin/marketplace.json")"
  overrides="$(jq -c '.skillOverrides // {}' "$ws/.claude-plugin/repo-scope.json")"
  settings="$checkout/$LOCAL_SETTINGS"

  # A settings file that isn't ignored would be committed with the scope in it
  if ! git -C "$checkout" check-ignore -q "$LOCAL_SETTINGS"; then
    log "  skip $checkout: $LOCAL_SETTINGS is not gitignored there"; return
  fi

  case "$MODE" in
    apply)
      ( cd "$checkout"
        claude plugin marketplace add "$ws" --scope local > /dev/null
        for p in $plugins; do claude plugin install "$p@$market" --scope local > /dev/null; done )
      [ -f "$settings" ] || echo '{}' > "$settings"
      edit_overrides "$settings" "$overrides" add > "$settings.tmp" && mv "$settings.tmp" "$settings"
      log "  scoped $market to $checkout"
      ;;
    check)
      # Ask Claude Code: in a worktree it keeps the plugin settings with the main checkout
      installed="$(cd "$checkout" && claude plugin list --json 2> /dev/null || echo '[]')"
      for p in $plugins; do
        jq -e --arg id "$p@$market" --arg path "$checkout" \
          'any(.[]; .id == $id and .projectPath == $path and .enabled)' <<< "$installed" > /dev/null || ok=false
      done
      jq -e --argjson o "$overrides" '(.skillOverrides // {}) | contains($o)' "$settings" > /dev/null 2>&1 || ok=false
      if $ok; then log "  ok    $checkout"; else log "  drift $checkout (run apply)"; drift=1; fi
      ;;
    remove)
      ( cd "$checkout"
        for p in $plugins; do claude plugin uninstall "$p@$market" --scope local > /dev/null 2>&1 || true; done )
      if [ -f "$settings" ]; then
        edit_overrides "$settings" "$overrides" remove \
          | jq --arg m "$market" 'del(.extraKnownMarketplaces[$m])' > "$settings.tmp" && mv "$settings.tmp" "$settings"
      fi
      log "  removed $market from $checkout"
      ;;
    *) die "unknown mode: $MODE (apply|check|remove)" ;;
  esac
}

found=0
all_checkouts="$(checkouts)"
while read -r ws; do
  [ -n "$ws" ] || continue
  repos="$(jq -r '.repos[]' "$ws/.claude-plugin/repo-scope.json")"
  log "$(jq -r .name "$ws/.claude-plugin/marketplace.json") (from $ws)"
  while read -r checkout; do
    [ -n "$checkout" ] && [ -d "$checkout" ] && [ "$checkout" != "$ws" ] || continue
    [ -z "${CHECKOUT:-}" ] || [ "$checkout" = "${CHECKOUT%/}" ] || continue
    remote="$(git -C "$checkout" remote get-url origin 2> /dev/null)" || continue
    grep -qxF "$(normalize "$remote")" <<< "$repos" || continue
    process "$ws" "$checkout"; found=1
  done <<< "$all_checkouts"
done <<< "$(scoped_workspaces)"

[ "$found" = 1 ] || log "No checkouts of a scoped repo found"
exit "$drift"
