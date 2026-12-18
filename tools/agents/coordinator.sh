#!/usr/bin/env bash
# One coordinator pass: pick agent-ready Linear tickets, run headless Claude per ticket in its own
# worktree (author, then an independent review with one fix round), ship through git:ship, and record
# each ticket's outcome. Dependabot PRs are handled alongside by dependabot.sh.
#   TICKET     work only this ticket (it must still qualify), e.g. DEV-51
#   DRY_RUN    true to pick and print the plan without starting workers or writing Linear
#   MAX_PARALLEL / MAX_OPEN override coordinator.yaml
# State: $STATE_DIR/tickets/<ID>.json, logs in $STATE_DIR/runs/. Exits 0 in quiet hours (23:00-08:00 ET).
set -euo pipefail
# flow forces color, which makes gh color its --json output and breaks jq
unset CLICOLOR_FORCE FORCE_COLOR

here="$(cd "$(dirname "$0")" && pwd)"
system_root="$(cd "$here/../.." && pwd)"
cfg="$here/coordinator.yaml"
STATE_DIR="${STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/agent-coordinator}"
TICKET="${TICKET:-}"
DRY_RUN="${DRY_RUN:-false}"
REPOS_ROOT="${REPOS_ROOT:-$HOME/workspaces/github.com}"

mkdir -p "$STATE_DIR/tickets" "$STATE_DIR/runs"
run_log="$STATE_DIR/runs/$(date +%Y%m%dT%H%M%S).log"
# The running log ($STATE_DIR/coordinator.log) spans passes; each pass also keeps its own full log
log() { printf '%s %s\n' "$(date '+%F %H:%M:%S')" "$*" | tee -a "$run_log" "$STATE_DIR/coordinator.log" >&2; }

hour=$(TZ=America/New_York date +%-H)
if [ "$DRY_RUN" != true ] && { [ "$hour" -ge 23 ] || [ "$hour" -lt 8 ]; }; then
  log "quiet hours (23:00-08:00 ET); nothing started"
  exit 0
fi

exec 9> "$STATE_DIR/lock"
flock -n 9 || { log "another pass is running"; exit 0; }

# Dependabot PRs take no worker slot and no Claude call; they run alongside the tickets
COORDINATOR_LOCKED=1 DRY_RUN="$DRY_RUN" STATE_DIR="$STATE_DIR" REPOS_ROOT="$REPOS_ROOT" \
  "$here/dependabot.sh" 2>&1 | tee -a "$run_log" "$STATE_DIR/coordinator.log" >&2 &
dependabot_pid=$!

team=$(yq -r '.linear.team' "$cfg")
ready=$(yq -r '.linear.ready_label' "$cfg")
skip=$(yq -r '.linear.skip_labels | join(", ")' "$cfg")
projects=$(yq -r '.projects | keys | join(", ")' "$cfg")
max_parallel="${MAX_PARALLEL:-$(yq -r '.limits.max_parallel' "$cfg")}"
max_open="${MAX_OPEN:-$(yq -r '.limits.max_open' "$cfg")}"
budget=$(yq -r '.limits.worker_budget_usd' "$cfg")
follow_up_cap=$(yq -r '.limits.follow_ups // 2' "$cfg")
log "pass start${TICKET:+ for $TICKET}$([ "$DRY_RUN" != true ] || echo ' (dry run)')"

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
  # The replacement is quoted: bash 5.2 otherwise expands & in it to the matched text
  for kv in "$@"; do text=${text//"{{${kv%%=*}}}"/"${kv#*=}"}; done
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
    "PROJECTS=$projects" "SKIP_LABELS=$skip" "HELD=${held_list:-none}" "ONLY=$only")" \
    --allowedTools "${linear_read[@]}" --disallowedTools "${deny[@]}" "${linear_write[@]}") || exit 1
  queue=$(jq -c '.structured_output.tickets // []' <<< "$out")
  [ -n "$TICKET" ] || jq '{updated: (now | todate), tickets: .}' <<< "$queue" > "$STATE_DIR/queue.json"
  picked=$(jq -c --argjson n "$room" '.[:$n]' <<< "$queue")
fi
log "picked: $(jq -r 'map(.id) | join(", ") | if . == "" then "none" else . end' <<< "$picked")"

if [ "$DRY_RUN" = true ]; then
  jq -r '.[] | "  would start \(.id) [\(.project)] \(.title) on \(.branch)"' <<< "$picked" | tee -a "$run_log"
  for id in "${resume[@]}"; do log "  would resume $id ($(state "$id" | jq -r .status))"; done
  wait "$dependabot_pid" || true
  exit 0
fi

author_schema='{"type":"object","properties":{"outcome":{"type":"string","enum":["ready","blocked","failed"]},"user_facing":{"type":"boolean"},"user_facing_reason":{"type":"string"},"summary":{"type":"string"}},"required":["outcome","user_facing","summary"]}'
review_schema='{"type":"object","properties":{"verdict":{"type":"string","enum":["pass","fail"]},"criteria":{"type":"array","items":{"type":"object","properties":{"criterion":{"type":"string"},"met":{"type":"boolean"}},"required":["criterion","met"]}},"findings":{"type":"array","items":{"type":"object","properties":{"severity":{"type":"string","enum":["blocking","minor"]},"file":{"type":"string"},"line":{"type":"integer"},"problem":{"type":"string"},"fix":{"type":"string"}},"required":["severity","problem"]}},"user_facing":{"type":"boolean"},"user_facing_reason":{"type":"string"},"follow_ups":{"type":"array","items":{"type":"object","properties":{"title":{"type":"string"},"why":{"type":"string"}},"required":["title","why"]}},"summary":{"type":"string"}},"required":["verdict","criteria","findings","user_facing","follow_ups","summary"]}'
ship_schema='{"type":"object","properties":{"outcome":{"type":"string","enum":["merged","on-ask","waiting-ci","merge-queued","stopped-red","needs-decision","failed"]},"pr_url":{"type":"string"},"reds":{"type":"integer"},"summary":{"type":"string"}},"required":["outcome","pr_url","reds","summary"]}'
# The reviewer reads code and Linear only
review_deny=(Edit Write NotebookEdit "Bash(git commit *)" "Bash(git checkout *)" "Bash(git switch *)" "Bash(git reset *)"
  "Bash(git stash *)" "Bash(git restore *)" "Bash(git rebase *)" "Bash(flow exec system/git:ship *)" "${linear_write[@]}")

# step <id> <name> <schema> <prompt> [claude args]: one claude call in the ticket's worktree; adds its
# cost to the ticket and prints .structured_output (empty on failure)
step() {
  local id=$1 name=$2 schema=$3 prompt=$4 wt out
  shift 4
  wt=$(state "$id" | jq -r .worktree)
  save_state "$id" '.step = $n | .step_started = (now | todate)' --arg n "$name"
  out=$(cd "$wt" && claude_json "$id $name" "$schema" "$prompt" --max-budget-usd "$budget" "$@") ||
    { save_state "$id" 'del(.step, .step_started)'; return 1; }
  save_state "$id" 'del(.step, .step_started) | .cost_usd = ((.cost_usd // 0) + $c) | .session = (if $n == "review" then .session else $sid end)' \
    --argjson c "$(jq -r '.total_cost_usd // 0' <<< "$out")" --arg sid "$(jq -r '.session_id // ""' <<< "$out")" \
    --arg n "${name%% *}"
  jq -c .structured_output <<< "$out"
}

fail_ticket() { save_state "$1" '.status = "failed" | .summary = $s' --arg s "$2"; log "$1: failed: $2"; }

# Label the PR on GitHub; the label is created in the repo on first use
label_pr() {
  local repo=$1 pr=$2 label=$3 color=$4 desc=$5
  gh label create "$label" -R "$repo" --color "$color" --description "$desc" > /dev/null 2>&1 || true
  # REST, because `gh pr edit` fails on repos that still answer for Projects (classic)
  gh api -X POST "repos/$repo/issues/${pr##*/}/labels" -f "labels[]=$label" > /dev/null 2>> "$run_log" ||
    log "could not label $pr $label"
}

# run_ticket <id> <mode>: author -> independent review (one fix round) -> ship, or needs-decision.
# A ticket left waiting on CI or quiet hours resumes straight at ship.
run_ticket() {
  local id=$1 mode=$2 s wt repo res verdict uf round findings body outcome
  s=$(state "$id")
  wt=$(jq -r .worktree <<< "$s")
  repo=$(jq -r .repo <<< "$s")
  body="$STATE_DIR/tickets/$id.pr.md"
  [ -d "$wt" ] || { fail_ticket "$id" "worktree $wt is gone"; return 0; }
  local common=("TICKET=$id" "TITLE=$(jq -r .title <<< "$s")" "REPO=$repo" "BRANCH=$(jq -r .branch <<< "$s")" "BODY_FILE=$body"
    "RULES=$(cat "$here/prompts/rules.md")")
  local worker_tools=(--allowedTools "${linear_read[@]}" "${linear_write[@]}" mcp__claude_ai_Linear__list_comments)

  if [ "$mode" != resume-ship ]; then
    log "$id: author ($mode) in $wt"
    res=$(step "$id" author "$author_schema" "$(render "$here/prompts/author.md" "${common[@]}" "MODE=$mode")" \
      "${worker_tools[@]}" --disallowedTools "${deny[@]}" "Bash(flow exec system/git:ship *)") ||
      { fail_ticket "$id" "author exited without a result; see the run log"; return 0; }
    outcome=$(jq -r .outcome <<< "$res")
    save_state "$id" '.summary = $s | .user_facing = $uf' --arg s "$(jq -r .summary <<< "$res")" --argjson uf "$(jq .user_facing <<< "$res")"
    if [ "$outcome" != ready ]; then
      save_state "$id" '.status = $o' --arg o "$outcome"
      log "$id: author $outcome: $(jq -r .summary <<< "$res" | tr '\n' ' ')"
      return 0
    fi
    local sid base prior=""
    sid=$(state "$id" | jq -r .session)
    base=$(git -C "$wt" symbolic-ref -q --short refs/remotes/origin/HEAD 2> /dev/null | sed 's|^origin/||' || true)
    for round in 1 2; do
      res=$(step "$id" "review $round" "$review_schema" "$(render "$here/prompts/review.md" "TICKET=$id" "REPO=$repo" \
        "BASE=${base:-main}" "ROUND=$round" "PRIOR=$prior")" --allowedTools "${linear_read[@]}" mcp__claude_ai_Linear__list_comments \
        --disallowedTools "${deny[@]}" "${review_deny[@]}") || { fail_ticket "$id" "review $round exited without a result"; return 0; }
      printf '%s\n' "$res" > "$STATE_DIR/tickets/$id.review$round.json"
      jq -r '.follow_ups[]? | "- \(.title): \(.why)"' <<< "$res" >> "$STATE_DIR/tickets/$id.followups"
      verdict=$(jq -r .verdict <<< "$res")
      findings=$(jq -r '.findings[] | "- [\(.severity)] \(.file // "")\(if .line then ":\(.line)" else "" end) \(.problem) Expected: \(.fix // "-")"' <<< "$res")
      jq -e .user_facing <<< "$res" > /dev/null && save_state "$id" '.user_facing = true'
      save_state "$id" '.review = $v' --arg v "round $round: $verdict"
      log "$id: review $round: $verdict ($(jq '[.findings[] | select(.severity == "blocking")] | length' <<< "$res") blocking)"
      [ "$verdict" = fail ] || break
      if [ "$round" = 2 ]; then
        uf=$(state "$id" | jq -r '.user_facing // false')
        res=$(step "$id" needs-decision "$ship_schema" "$(render "$here/prompts/needs-decision.md" "${common[@]}" \
          "FINDINGS=$findings" "UF_LABEL=$([ "$uf" = true ] && echo 'and the label "user-facing"')")" --resume "$sid" \
          --allowedTools "Bash(flow exec system/git:ship *)" "${worker_tools[@]:1}" \
          --disallowedTools "${deny[@]}" "Bash(flow exec system/git:ship *--merge*)") ||
          { fail_ticket "$id" "needs-decision handoff exited without a result"; return 0; }
        save_state "$id" '.status = "needs-decision" | .pr = $pr | .summary = $s' --arg pr "$(jq -r .pr_url <<< "$res")" --arg s "$(jq -r .summary <<< "$res")"
        [ "$uf" != true ] || [ -z "$(jq -r .pr_url <<< "$res")" ] ||
          label_pr "$repo" "$(jq -r .pr_url <<< "$res")" user-facing F2C94C "Changes user-visible output, exit codes, UI or config"
        log "$id: needs-decision after two failed reviews"
        return 0
      fi
      res=$(step "$id" fix "$author_schema" "$(render "$here/prompts/fix.md" "${common[@]}" "FINDINGS=$findings")" --resume "$sid" \
        "${worker_tools[@]}" --disallowedTools "${deny[@]}" "Bash(flow exec system/git:ship *)") ||
        { fail_ticket "$id" "fix round exited without a result"; return 0; }
      [ "$(jq -r .outcome <<< "$res")" = ready ] || { fail_ticket "$id" "fix round: $(jq -r .summary <<< "$res")"; return 0; }
      jq -e .user_facing <<< "$res" > /dev/null && save_state "$id" '.user_facing = true'
      prior="This is the second and last review. The first review's findings were:
$findings
The author's answer to each finding is in $body.review. Judge whether each blocking finding is fixed or convincingly explained; do not re-raise what is settled, and raise new problems only if the fixes introduced them."
    done
  fi

  s=$(state "$id")
  uf=$(jq -r '.user_facing // false' <<< "$s")
  local ship_args=(--allowedTools "Bash(flow exec system/git:ship *)" "${worker_tools[@]:1}" --disallowedTools "${deny[@]}")
  [ "$mode" = resume-ship ] || ship_args+=(--resume "$(jq -r .session <<< "$s")")
  res=$(step "$id" ship "$ship_schema" "$(render "$here/prompts/ship.md" "${common[@]}" "REDS=$(jq -r '.reds // 0' <<< "$s")" \
    "USER_FACING=$([ "$uf" = true ] && echo yes || echo no)" "FOLLOW_UP_CAP=$follow_up_cap" \
    "REVIEW=$(for f in "$STATE_DIR/tickets/$id".review?.json; do [ -f "$f" ] && jq -r --arg r "${f: -6:1}" \
      '"review \($r): \(.verdict), \([.findings[] | select(.severity == "blocking")] | length) blocking: \(.summary | gsub("\n"; " "))"' "$f"; done)" \
    "FOLLOW_UPS=$(sort -u "$STATE_DIR/tickets/$id.followups" 2> /dev/null || true)" \
    "MODE=$([ "$mode" = resume-ship ] && echo "resume: a previous run left it at '$(jq -r .status <<< "$s")'; pick up from the PR" || echo new)")" \
    "${ship_args[@]}") || { fail_ticket "$id" "ship exited without a result; see the run log"; return 0; }
  outcome=$(jq -r .outcome <<< "$res")
  save_state "$id" '.status = $o | .pr = (if $pr == "" then .pr else $pr end) | .reds = $r | .summary = $sum | .runs = ((.runs // 0) + 1)' \
    --arg o "$outcome" --arg pr "$(jq -r .pr_url <<< "$res")" --argjson r "$(jq -r .reds <<< "$res")" --arg sum "$(jq -r .summary <<< "$res")"
  log "$id: $outcome: $(jq -r .summary <<< "$res" | tr '\n' ' ')"
  s=$(state "$id")
  if [ "$uf" = true ] && [ -n "$(jq -r '.pr // ""' <<< "$s")" ]; then
    label_pr "$repo" "$(jq -r .pr <<< "$s")" user-facing F2C94C "Changes user-visible output, exit codes, UI or config"
  fi
  if [ "$outcome" = merged ]; then
    local checkout="$REPOS_ROOT/$repo"
    git -C "$checkout" worktree remove "$wt" 2>> "$run_log" && log "$id: removed worktree $wt" || true
    git -C "$checkout" branch -D "$(jq -r .branch <<< "$s")" > /dev/null 2>> "$run_log" || true
  fi
}

jobs_running() { jobs -rp | wc -l; }
throttle() { while [ "$(jobs_running)" -ge "$max_parallel" ]; do wait -n || true; done; }

for id in "${resume[@]}"; do
  throttle
  # A worker cut off before shipping redoes the author and review steps on its branch
  if [ "$(state "$id" | jq -r .status)" = working ]; then
    run_ticket "$id" "continue: an earlier run was cut off; pick up from the commits already on the branch" &
  else
    run_ticket "$id" resume-ship &
  fi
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
  run_ticket "$id" "new" &
done < <(jq -r '.[] | [.id, .title, .project, .branch] | @tsv' <<< "$picked")

wait
log "pass done; full log $run_log"
