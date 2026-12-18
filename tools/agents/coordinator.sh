#!/usr/bin/env bash
# One coordinator pass: pick agent-ready Linear tickets, run a headless Claude worker per ticket in
# its own worktree, ship through git:ship, and record each ticket's outcome.
#   TICKET     work only this ticket (it must still qualify), e.g. DEV-51
#   DRY_RUN    true to pick and print the plan without starting workers or writing Linear
#   MAX_PARALLEL / MAX_OPEN override coordinator.yaml
# State: $STATE_DIR/tickets/<ID>.json, logs in $STATE_DIR/runs/. Exits 0 in quiet hours (23:00-08:00 ET).
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
system_root="$(cd "$here/../.." && pwd)"
cfg="$here/coordinator.yaml"
STATE_DIR="${STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/agent-coordinator}"
TICKET="${TICKET:-}"
DRY_RUN="${DRY_RUN:-false}"
REPOS_ROOT="${REPOS_ROOT:-$HOME/workspaces/github.com}"

mkdir -p "$STATE_DIR/tickets" "$STATE_DIR/runs"
run_log="$STATE_DIR/runs/$(date +%Y%m%dT%H%M%S).log"
log() { printf '%s %s\n' "$(date +%H:%M:%S)" "$*" | tee -a "$run_log" >&2; }

hour=$(TZ=America/New_York date +%-H)
if [ "$DRY_RUN" != true ] && { [ "$hour" -ge 23 ] || [ "$hour" -lt 8 ]; }; then
  log "quiet hours (23:00-08:00 ET); nothing started"
  exit 0
fi

exec 9> "$STATE_DIR/lock"
flock -n 9 || { log "another pass is running"; exit 0; }

team=$(yq -r '.linear.team' "$cfg")
ready=$(yq -r '.linear.ready_label' "$cfg")
skip=$(yq -r '.linear.skip_labels | join(", ")' "$cfg")
projects=$(yq -r '.projects | keys | join(", ")' "$cfg")
max_parallel="${MAX_PARALLEL:-$(yq -r '.limits.max_parallel' "$cfg")}"
max_open="${MAX_OPEN:-$(yq -r '.limits.max_open' "$cfg")}"
budget=$(yq -r '.limits.worker_budget_usd' "$cfg")

# Release and tag paths stay closed to every agent here; pushes and merges go through git:ship only
deny=(
  "Bash(git tag *)" "Bash(git push *)" "Bash(gh pr merge *)" "Bash(gh pr ready *)" "Bash(gh release *)"
  "Bash(gh workflow run *)" "Bash(gh api *)" "Bash(flow publish *)" "Bash(mochi publish *)"
  "Bash(flow exec system/git:ship * --authorization*)" "mcp__mochi__execute" "mcp__flow__execute"
  "mcp__claude_ai_Linear__save_release" "mcp__claude_ai_Linear__save_release_note"
)
linear_read=(mcp__claude_ai_Linear__list_issues mcp__claude_ai_Linear__get_issue mcp__claude_ai_Linear__whoami)
linear_write=(mcp__claude_ai_Linear__save_issue mcp__claude_ai_Linear__save_comment)

# claude_json <name> <schema> <prompt> [claude args...]: prints the JSON envelope; cost goes to the log
claude_json() {
  local name=$1 schema=$2 prompt=$3 out
  shift 3
  out=$(claude -p "$prompt" --output-format json --json-schema "$schema" --permission-mode auto \
    --permission-prompts none -n "agent-coordinator: $name" "$@" 2>> "$run_log") || {
    log "$name: claude exited non-zero"
    printf '%s\n' "$out" >> "$run_log"
    return 1
  }
  log "$name: cost \$$(jq -r '.total_cost_usd // 0' <<< "$out")"
  printf '%s\n' "$out"
}

render() { # render <template> KEY=value...: fills {{KEY}} placeholders
  local text
  text=$(cat "$1")
  shift
  local kv
  for kv in "$@"; do text=${text//"{{${kv%%=*}}}"/${kv#*=}}; done
  printf '%s\n' "$text"
}

state() { cat "$STATE_DIR/tickets/$1.json"; }
save_state() { # save_state <id> <jq filter> [jq args...]
  local id=$1 filter=$2 f="$STATE_DIR/tickets/$1.json"
  shift 2
  [ -f "$f" ] || echo '{}' > "$f"
  jq "$@" "$filter | .updated = (now | todate)" "$f" > "$f.tmp" && mv "$f.tmp" "$f"
}

# Held tickets: started and not yet merged, closed, stopped or blocked. "working" means a worker
# was cut off (timeout, reboot), so it resumes like the rest.
held=() resume=() closeout=()
for f in "$STATE_DIR"/tickets/*.json; do
  [ -f "$f" ] || continue
  id=$(basename "$f" .json)
  status=$(jq -r .status "$f")
  case "$status" in working | waiting-ci | merge-queued | on-ask) ;; *) continue ;; esac
  pr=$(jq -r '.pr // ""' "$f")
  repo=$(jq -r .repo "$f")
  if [ -n "$pr" ]; then
    pr_state=$(gh pr view "$pr" -R "$repo" --json state -q .state 2> /dev/null || echo UNKNOWN)
    case "$pr_state" in
      MERGED | CLOSED)
        closeout+=("$id $pr_state $pr")
        continue
        ;;
    esac
  fi
  held+=("$id")
  [ "$status" = on-ask ] || resume+=("$id")
done
log "held: ${held[*]:-none}; resuming: ${resume[*]:-none}; finished outside a run: ${#closeout[@]}"

if [ "${#closeout[@]}" -gt 0 ] && [ "$DRY_RUN" != true ]; then
  if claude_json closeout '{"type":"object","properties":{"updated":{"type":"array","items":{"type":"string"}}},"required":["updated"]}' \
    "$(render "$here/prompts/closeout.md" "TICKETS=$(printf '%s\n' "${closeout[@]}")")" \
    --allowedTools "${linear_read[@]}" "${linear_write[@]}" --disallowedTools "${deny[@]}" > /dev/null; then
    for line in "${closeout[@]}"; do
      read -r id pr_state _ <<< "$line"
      save_state "$id" '.status = ($s | ascii_downcase)' --arg s "$pr_state"
    done
  fi
fi

# New tickets fill whatever room max_open leaves
picked='[]'
room=$((max_open - ${#held[@]}))
[ -z "$TICKET" ] || room=1
if [ "$room" -gt 0 ]; then
  only=""
  [ -z "$TICKET" ] || only="Consider only $TICKET; return nothing if it does not qualify."
  held_list=$(IFS=,; echo "${held[*]}")
  pick_schema='{"type":"object","properties":{"tickets":{"type":"array","items":{"type":"object","properties":{"id":{"type":"string"},"title":{"type":"string"},"project":{"type":"string"},"branch":{"type":"string"}},"required":["id","title","project","branch"]}}},"required":["tickets"]}'
  out=$(claude_json pick "$pick_schema" "$(render "$here/prompts/pick.md" "TEAM=$team" "READY_LABEL=$ready" \
    "PROJECTS=$projects" "SKIP_LABELS=$skip" "HELD=${held_list:-none}" "LIMIT=$room" "ONLY=$only")" \
    --allowedTools "${linear_read[@]}" --disallowedTools "${deny[@]}" "${linear_write[@]}") || exit 1
  picked=$(jq -c '.structured_output.tickets // []' <<< "$out")
fi
log "picked: $(jq -r 'map(.id) | join(", ") | if . == "" then "none" else . end' <<< "$picked")"

if [ "$DRY_RUN" = true ]; then
  jq -r '.[] | "  would start \(.id) [\(.project)] \(.title) on \(.branch)"' <<< "$picked" | tee -a "$run_log"
  for id in "${resume[@]}"; do log "  would resume $id ($(state "$id" | jq -r .status))"; done
  exit 0
fi

worker_schema='{"type":"object","properties":{"outcome":{"type":"string","enum":["merged","on-ask","waiting-ci","merge-queued","stopped-red","blocked","failed"]},"pr_url":{"type":"string"},"reds":{"type":"integer"},"summary":{"type":"string"}},"required":["outcome","pr_url","reds","summary"]}'

# run_worker <id> <mode>: the ticket's state file already holds repo, branch, worktree and title
run_worker() {
  local id=$1 mode=$2 s wt out outcome
  s=$(state "$id")
  wt=$(jq -r .worktree <<< "$s")
  [ -d "$wt" ] || { save_state "$id" '.status = "failed" | .summary = "worktree is gone"'; log "$id: worktree $wt is gone"; return 0; }
  log "$id: $mode in $wt"
  out=$(cd "$wt" && claude_json "$id" "$worker_schema" "$(render "$here/prompts/worker.md" "TICKET=$id" \
    "TITLE=$(jq -r .title <<< "$s")" "REPO=$(jq -r .repo <<< "$s")" "BRANCH=$(jq -r .branch <<< "$s")" \
    "MODE=$mode" "REDS=$(jq -r '.reds // 0' <<< "$s")")" \
    --max-budget-usd "$budget" --allowedTools "Bash(flow exec system/git:ship *)" "${linear_read[@]}" \
    "${linear_write[@]}" mcp__claude_ai_Linear__list_comments --disallowedTools "${deny[@]}") || {
    save_state "$id" '.status = "failed" | .summary = "worker exited without a result; see the run log"'
    return 0
  }
  outcome=$(jq -r .structured_output.outcome <<< "$out")
  # A first red that was fixed and is waiting again stays resumable; red-once marks a worker cut off mid-fix
  save_state "$id" '.status = $o | .pr = (if $pr == "" then .pr else $pr end) | .reds = $r | .summary = $sum
    | .cost_usd = ((.cost_usd // 0) + $c) | .runs = ((.runs // 0) + 1)' \
    --arg o "$outcome" --arg pr "$(jq -r .structured_output.pr_url <<< "$out")" \
    --argjson r "$(jq -r .structured_output.reds <<< "$out")" --arg sum "$(jq -r .structured_output.summary <<< "$out")" \
    --argjson c "$(jq -r '.total_cost_usd // 0' <<< "$out")"
  log "$id: $outcome: $(jq -r .structured_output.summary <<< "$out" | tr '\n' ' ')"
  if [ "$outcome" = merged ]; then
    local checkout="$REPOS_ROOT/$(jq -r .repo <<< "$s")"
    git -C "$checkout" worktree remove "$wt" 2>> "$run_log" && log "$id: removed worktree $wt" || true
    git -C "$checkout" branch -D "$(jq -r .branch <<< "$s")" > /dev/null 2>> "$run_log" || true
  fi
}

jobs_running() { jobs -rp | wc -l; }
throttle() { while [ "$(jobs_running)" -ge "$max_parallel" ]; do wait -n || true; done; }

for id in "${resume[@]}"; do
  throttle
  run_worker "$id" "resume: a previous run left it at '$(state "$id" | jq -r .status)'; pick up from the PR" &
done

while IFS=$'\t' read -r id title project branch; do
  [ -n "$id" ] || continue
  repo=$(p="$project" yq -r '.projects[strenv(p)] // ""' "$cfg")
  [ -n "$repo" ] || { log "$id: project '$project' has no repo in coordinator.yaml; skipped"; continue; }
  # A ticket picked again (say, after its needs-decision label came off) keeps its worktree
  wt=$(jq -r '.worktree // ""' "$STATE_DIR/tickets/$id.json" 2> /dev/null || true)
  if [ -z "$wt" ] || [ ! -d "$wt" ]; then
    wt=$(cd "$REPOS_ROOT/$repo" && "$system_root/dev/worktrees.sh" new "$branch" 2>> "$run_log" | tail -n 1) || {
      log "$id: could not create a worktree for $branch in $repo"
      continue
    }
  fi
  save_state "$id" '.id = $id | .title = $t | .repo = $r | .branch = $b | .worktree = $w | .status = "working" | .reds = 0
    | .started = (now | todate)' --arg id "$id" --arg t "$title" --arg r "$repo" --arg b "$branch" --arg w "$wt"
  throttle
  run_worker "$id" "new" &
done < <(jq -r '.[] | [.id, .title, .project, .branch] | @tsv' <<< "$picked")

wait
log "pass done; log $run_log"
