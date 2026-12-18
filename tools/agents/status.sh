#!/usr/bin/env bash
# Coordinator status on this machine: what is running, what is pending, what has run, and the
# running log. LINES sets how much of the log to show (default 30).
set -euo pipefail
# flow forces color, which makes gh color its --json output and breaks jq
unset CLICOLOR_FORCE FORCE_COLOR
here="$(cd "$(dirname "$0")" && pwd)"
dir="${STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/agent-coordinator}"
shopt -s nullglob
files=("$dir"/tickets/*.json)
tickets='[]'
[ "${#files[@]}" -eq 0 ] || tickets=$(jq -s 'sort_by(.updated) | reverse' "${files[@]}")
row='"  \(.id)  \(.status)\(if .user_facing then "  user-facing" else "" end)  reds \(.reds // 0)  $\((.cost_usd // 0) * 100 | round / 100)  \(.pr // "-")"'

echo "== Running"
if [ -e "$dir/lock" ] && ! flock -n "$dir/lock" true 2> /dev/null; then
  echo "  a pass is running (started $(grep -h 'pass start' "$dir/coordinator.log" 2> /dev/null | tail -n 1 | cut -c1-19))"
  jq -r '.[] | select(.step) | "  \(.id)  \(.step) since \(.step_started)  \(.title)"' <<< "$tickets"
else
  echo "  nothing; next pass: $(systemctl --user show agent-coordinator.timer -p NextElapseUSecRealtime --value 2> /dev/null || true)" |
    sed 's/: $/: timer off/'
fi

echo
echo "== Pending"
echo "  held (waiting on CI, a merge window or Jahvon):"
jq -r ".[] | select(.status | IN(\"waiting-ci\",\"merge-queued\",\"on-ask\",\"needs-decision\",\"stopped-red\",\"blocked\",\"failed\")) | $row" <<< "$tickets"
if [ -f "$dir/queue.json" ]; then
  echo "  agent-ready queue as of $(jq -r .updated "$dir/queue.json"):"
  jq -r --argjson held "$(jq '[.[].id]' <<< "$tickets")" \
    '.tickets[] | select(.id as $i | $held | index($i) | not) | "  \(.id)  [\(.project)]  \(.title)"' "$dir/queue.json"
fi
echo "  Dependabot PRs open in active repos:"
owners=$(yq -r '.dependabot.owners | map("--owner=" + .) | join(" ")' "$here/coordinator.yaml")
# shellcheck disable=SC2086
gh search prs --author app/dependabot $owners --state open --limit 200 --json repository,url,title 2> /dev/null |
  jq -r --arg active "$("$here/repos.sh" 2> /dev/null)" \
    '.[] | select(.repository.nameWithOwner as $r | $active | split("\n") | index($r)) | "  \(.url)  \(.title)"' || true

echo
echo "== Has run (newest first)"
jq -r ".[] | select(.status | IN(\"merged\",\"closed\")) | $row" <<< "$tickets" | head -n 15

echo
echo "== Log ($dir/coordinator.log)"
tail -n "${LINES:-30}" "$dir/coordinator.log" 2> /dev/null | sed 's/^/  /' || echo "  empty"
