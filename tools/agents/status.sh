#!/usr/bin/env bash
# Print every ticket the coordinator has touched, newest first, and the timer's next pass.
set -euo pipefail
dir="${STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/agent-coordinator}"
shopt -s nullglob
files=("$dir"/tickets/*.json)
if [ "${#files[@]}" -eq 0 ]; then
  echo "no tickets yet"
else
  jq -rs 'sort_by(.updated) | reverse | .[] |
    "\(.id)\t\(.status)\t\(if .user_facing then "user-facing\t" else "" end)\(.review // "")\treds \(.reds // 0)\t$\((.cost_usd // 0) * 100 | round / 100)\t\(.pr // "-")\n\t\(.summary // "" | gsub("\n"; " "))"' "${files[@]}"
fi
echo
echo "Dependabot PRs waiting on a decision:"
for repo in $(yq -r '.projects[]' "$(dirname "$0")/coordinator.yaml" | sort -u); do
  gh pr list -R "$repo" --author app/dependabot --label needs-decision --json number,title,url \
    -q '.[] | "  \(.url)  \(.title)"' 2> /dev/null || true
done
echo
systemctl --user list-timers agent-coordinator.timer --no-pager 2> /dev/null | head -n 2 || true
ls -t "$dir"/runs/*.log 2> /dev/null | head -n 1 | sed 's/^/last log: /'
