#!/usr/bin/env bash
# Dependabot PRs in the coordinator's repos. A PR ships through git:ship --merge, with the
# authorization in coordinator.yaml, when CI is green, every update is patch or minor (or it is a
# security update, whatever the version), and every file under a .ship.yaml deploy path was built
# on the PR by the check that coordinator.yaml's site_builds names for it. Everything else gets the
# needs-decision label and one comment, and is left alone until that label comes off. No Claude calls.
#   DRY_RUN  true to print what would happen
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
cfg="$here/coordinator.yaml"
STATE_DIR="${STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/agent-coordinator}"
REPOS_ROOT="${REPOS_ROOT:-$HOME/workspaces/github.com}"
DRY_RUN="${DRY_RUN:-false}"
mkdir -p "$STATE_DIR/dependabot"
log() { printf '%s dependabot: %s\n' "$(date +%H:%M:%S)" "$*" >&2; }

[ "$(yq -r '.dependabot.enabled // false' "$cfg")" = true ] || { log "disabled in coordinator.yaml"; exit 0; }
auth=$(yq -r '.dependabot.authorization // ""' "$cfg")

if [ -z "${COORDINATOR_LOCKED:-}" ]; then
  exec 9> "$STATE_DIR/lock"
  flock -n 9 || { log "a coordinator pass is running"; exit 0; }
fi

# major|minor|patch|unknown for one "from A to B"; only the leading numeric version counts
bump() {
  local a=${1#v} b=${2#v}
  [[ $a =~ ^[0-9]+(\.[0-9]+)* && $b =~ ^[0-9]+(\.[0-9]+)* ]] || { echo unknown; return; }
  a=${a%%[!0-9.]*} b=${b%%[!0-9.]*}
  IFS=. read -r a1 a2 _ <<< "$a"
  IFS=. read -r b1 b2 _ <<< "$b"
  if [ "$a1" != "$b1" ]; then echo major
  elif [ "${a2:-0}" != "${b2:-0}" ]; then echo minor
  else echo patch; fi
}

note() { # note <repo> <pr> <reasons>
  local repo=$1 pr=$2 reasons=$3
  if [ "$DRY_RUN" = true ]; then log "$repo#$pr would get needs-decision: $reasons"; return; fi
  gh label create needs-decision -R "$repo" --color F2994A \
    --description "Waiting on Jahvon's decision; agents leave it alone" > /dev/null 2>&1 || true
  # REST, because `gh pr edit` fails on repos that still answer for Projects (classic)
  gh api -X POST "repos/$repo/issues/$pr/labels" -f "labels[]=needs-decision" > /dev/null
  gh pr comment "$pr" -R "$repo" --body "Not merged automatically: $reasons.

The coordinator merges Dependabot PRs on its own only when CI is green, every update is a patch or minor version (security updates may be majors), and any file under a deploy path in \`.ship.yaml\` was built on the PR by its site check. Merge or close this yourself, or remove the \`needs-decision\` label to have it checked again." > /dev/null
  log "$repo#$pr: needs-decision: $reasons"
}

for repo in $(yq -r '.projects[]' "$cfg" | sort -u); do
  checkout="$REPOS_ROOT/$repo"
  default=$(gh repo view "$repo" --json defaultBranchRef -q .defaultBranchRef.name)
  ask_paths=$(gh api "repos/$repo/contents/.ship.yaml?ref=$default" -q .content 2> /dev/null | base64 -d 2> /dev/null |
    yq -r '.ask_paths[]? // ""' 2> /dev/null | sed 's/\*\*/*/g' || true)
  # Security updates: the PR's group applies only to security updates, or an open alert matches a
  # package and manifest it changes
  security_groups=$(gh api "repos/$repo/contents/.github/dependabot.yml?ref=$default" -q .content 2> /dev/null |
    base64 -d 2> /dev/null | yq -r '.updates[].groups | select(. != null) | to_entries | .[] | select(.value.applies-to == "security-updates") | .key' 2> /dev/null || true)
  alerts=$(gh api "repos/$repo/dependabot/alerts?state=open&per_page=100" \
    -q '[.[] | {pkg: .dependency.package.name, manifest: .dependency.manifest_path, ghsa: .security_advisory.ghsa_id}]' 2> /dev/null || echo '[]')
  builds=$(r="$repo" yq -o=json '.dependabot.site_builds[strenv(r)] // {}' "$cfg")
  prs=$(gh pr list -R "$repo" --author app/dependabot --state open \
    --json number,title,body,headRefName,headRefOid,labels,files)
  [ "$(jq length <<< "$prs")" -gt 0 ] || { log "$repo: no open Dependabot PRs"; continue; }

  while IFS= read -r p; do
    n=$(jq -r .number <<< "$p")
    head=$(jq -r .headRefName <<< "$p")
    sha=$(jq -r .headRefOid <<< "$p")
    jq -e '.labels | map(.name) | index("needs-decision")' <<< "$p" > /dev/null && { log "$repo#$n: waiting on Jahvon"; continue; }
    reasons=()
    text=$( { jq -r .title <<< "$p"; jq -r .body <<< "$p" | grep -E '^(Bumps|Updates) ' || true; })
    security=""
    group=$({ grep -oE 'the [A-Za-z0-9_.-]+ group' <<< "$text" || true; } | head -n 1 | awk '{print $2}')
    if [ -n "$group" ] && grep -qxF "$group" <<< "$security_groups"; then security="group $group"; fi
    fixed=$(jq -r --argjson files "$(jq '[.files[].path]' <<< "$p")" --arg text "$text" \
      '[.[] | .pkg as $pkg | select((.manifest as $m | $files | index($m)) and ($text | contains("`" + $pkg + "`") or contains("Bump " + $pkg + " "))) | .ghsa] | unique | join(", ")' <<< "$alerts")
    [ -z "$fixed" ] || security="${security:+$security, }fixes $fixed"

    # Every "from A to B" in the title and in the body's Bumps/Updates lines
    pairs=$(printf '%s\n' "$text" |
      { grep -oE 'from `?[^ `]+`? to `?[^ `]+' || true; } | sed -E 's/`//g; s/^from //; s/ to / /; s/[.,]$//' | sort -u)
    if [ -z "$pairs" ]; then
      reasons+=("couldn't tell which versions it updates")
    else
      while read -r a b; do
        kind=$(bump "$a" "${b%.}")
        case "$kind" in
          major) [ -n "$security" ] || reasons+=("major update $a -> ${b%.}, not a security update") ;;
          unknown) reasons+=("can't classify $a -> ${b%.} as patch or minor") ;;
        esac
      done <<< "$pairs"
    fi

    # Same reading of the rollup as git:ship: one {name, bucket, link} per check on the PR head
    checks=$(gh pr view "$n" -R "$repo" --json statusCheckRollup --jq '[.statusCheckRollup[] |
      if .__typename == "CheckRun" then
        {name, link: (.detailsUrl // ""), bucket: (if .status != "COMPLETED" then "pending"
          elif .conclusion == "SUCCESS" then "pass" elif .conclusion == "CANCELLED" then "cancel"
          elif (.conclusion == "NEUTRAL" or .conclusion == "SKIPPED") then "skipping" else "fail" end)}
      else
        {name: .context, link: (.targetUrl // ""), bucket: (if .state == "SUCCESS" then "pass"
          elif (.state == "PENDING" or .state == "EXPECTED") then "pending" else "fail" end)}
      end]')
    jq -e 'length > 0' <<< "$checks" > /dev/null || reasons+=("no CI checks reported")
    # A deploy-path file may ship only if the PR check that builds it ran and passed
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      while IFS= read -r pat; do
        [ -n "$pat" ] || continue
        # shellcheck disable=SC2254
        case "$f" in $pat) ;; *) continue ;; esac
        need=$(jq -r --arg f "$f" 'to_entries[] | .key as $k | select($f | test("^" + ($k | gsub("\\."; "\\.") | gsub("\\*"; ".*")) + "$")) | .value' <<< "$builds" | head -n 1)
        if [ -z "$need" ]; then
          reasons+=("$f is under deploy path $pat, and no PR check is set to build it")
        elif ! jq -e --arg c "$need" 'any(.[]; .name == $c and .bucket == "pass")' <<< "$checks" > /dev/null; then
          reasons+=("$f is under deploy path $pat, and the $need check didn't build it on this PR")
        fi
      done <<< "$ask_paths"
    done < <(jq -r '.files[].path' <<< "$p")

    failing=$(jq -r '[.[] | select(.bucket == "fail") | .name] | join(", ")' <<< "$checks")
    cancelled=$(jq -r '[.[] | select(.bucket == "cancel") | .link | select(test("runs/[0-9]+")) | capture("runs/(?<id>[0-9]+)").id] | unique | .[]' <<< "$checks")
    [ -z "$failing" ] || reasons+=("CI failing: $failing")

    if [ "${#reasons[@]}" -gt 0 ]; then
      note "$repo" "$n" "$(printf '%s; ' "${reasons[@]}" | sed 's/; $//')"
      continue
    fi
    # A cancelled job (often a runner that never came) gets one re-run per commit before it counts
    if [ -n "$cancelled" ]; then
      marker="$STATE_DIR/dependabot/${repo//\//-}-$n-$sha.rerun"
      if [ -f "$marker" ]; then
        note "$repo" "$n" "CI jobs were cancelled twice on ${sha:0:7}"
      elif [ "$DRY_RUN" != true ]; then
        for run in $cancelled; do gh run rerun "$run" -R "$repo" --failed > /dev/null 2>&1 || true; done
        touch "$marker"
        log "$repo#$n: re-ran cancelled CI; next pass checks again"
      fi
      continue
    fi
    if jq -e 'map(select(.bucket == "pending")) | length > 0' <<< "$checks" > /dev/null; then
      log "$repo#$n: CI still running"
      continue
    fi
    if [ "$DRY_RUN" = true ]; then log "$repo#$n: safe${security:+ (security: $security)}; would ship with --merge"; continue; fi
    [ -n "$auth" ] || { log "$repo#$n: safe, but no dependabot.authorization in coordinator.yaml; left open"; continue; }

    wt="$checkout/.claude/worktrees/dependabot-$n"
    git -C "$checkout" fetch -q origin "$head"
    git -C "$checkout" worktree add -q --force -B "$head" "$wt" FETCH_HEAD
    git -C "$wt" branch --unset-upstream 2> /dev/null || true
    set +e
    (cd "$wt" && flow exec system/git:ship -- --merge --authorization="$auth" --timeout=30) >&2
    code=$?
    set -e
    case $code in
      0) log "$repo#$n: merged" ;;
      3) note "$repo" "$n" "CI went red while shipping" ;;
      4 | 6) log "$repo#$n: green but not merged yet (exit $code); next pass retries" ;;
      *) log "$repo#$n: git:ship exit $code; left open" ;;
    esac
    git -C "$checkout" worktree remove --force "$wt" 2> /dev/null || true
    git -C "$checkout" branch -D "$head" > /dev/null 2>&1 || true
  done < <(jq -c '.[]' <<< "$prs")
done
