#!/bin/sh
# Ship the current branch: push it, open or update its draft PR, wait for CI, and with MERGE=true
# squash-merge it once every check on the pushed commit is green.
#   TITLE      PR title; required for a new PR unless the branch has exactly one commit
#   BODY_FILE  PR body; required for a new PR, replaces the body of an existing one
#   MERGE      true to mark the PR ready and squash-merge it when CI is green and the merge policy allows
#   AUTHORIZATION  Jahvon's own words authorizing the merge; required when the policy is on-ask
#   TIMEOUT    minutes to wait for CI (default 30)
#   DRY_RUN    true to print the plan without changing anything
# Exit: 0 shipped (or green without MERGE), 1 refused or failed, 3 CI red, 4 CI still pending,
#       5 green but on-ask and no AUTHORIZATION given, 6 green but it's quiet hours.
set -eu

die() { echo "[REFUSED] $*" >&2; exit 1; }
say() { echo "[ship] $*"; }

git rev-parse --is-inside-work-tree > /dev/null 2>&1 || die "not inside a git checkout"
branch=$(git symbolic-ref --short -q HEAD) || die "HEAD is detached; check out a branch first"

repo=$(gh repo view --json nameWithOwner -q .nameWithOwner)
default=$(gh repo view --json defaultBranchRef -q .defaultBranchRef.name)
case "$branch" in
  "$default" | main | master) die "'$branch' is the default branch; ship works from a feature branch only" ;;
esac

git fetch -q origin "$default"
ahead=$(git rev-list --count "origin/$default..HEAD")
[ "$ahead" -gt 0 ] || die "'$branch' has no commits ahead of origin/$default"
git diff --quiet HEAD -- 2> /dev/null || say "warning: uncommitted changes stay local; only commits ship"
sha=$(git rev-parse HEAD)

pr=$(gh pr list -R "$repo" --head "$branch" --state open --json number -q '.[0].number')

# Merge policy. auto: merge on green. on-ask: merge only with Jahvon's quoted authorization.
# Owners come from ship-policy.yaml beside this script; every other owner is on-ask. A repo's
# .ship.yaml can only make it stricter, and is read from the default branch so a PR can't loosen it.
policy=auto reason="$repo merges on green"
on_ask() { [ "$policy" = on-ask ] || { policy=on-ask reason=$1; }; }
if ! command -v yq > /dev/null; then
  on_ask "yq isn't installed, so the policy can't be read"
else
  owners=$(yq -r '.auto_owners[]' "$(dirname "$0")/ship-policy.yaml" 2> /dev/null) || owners=
  echo "$owners" | grep -qxF "${repo%%/*}" || on_ask "${repo%%/*} repos keep Jahvon's final say"
  changed=$(git diff --name-only "origin/$default...HEAD")
  echo "$changed" | grep -qxF .ship.yaml && on_ask "this PR changes .ship.yaml"
  if cfg=$(git show "origin/$default:.ship.yaml" 2> /dev/null); then
    if ! echo "$cfg" | yq -e 'type == "!!map"' > /dev/null 2>&1; then
      on_ask ".ship.yaml doesn't parse"
    else
      [ "$(echo "$cfg" | yq -r '.merge // "auto"')" = auto ] || on_ask ".ship.yaml sets merge: on-ask"
      # Patterns match like shell `case`, where * also crosses /; ** is accepted as *
      hit=$(echo "$cfg" | yq -r '.ask_paths[]? // ""' | sed 's/\*\*/*/g' | while IFS= read -r pat; do
        [ -n "$pat" ] || continue
        echo "$changed" | while IFS= read -r f; do
          case "$f" in ($pat) echo "$f"; break ;; esac
        done
      done | head -n 1)
      [ -z "$hit" ] || on_ask "$hit is an on-ask path in .ship.yaml"
    fi
  fi
  if [ -n "$pr" ]; then
    author=$(gh pr view "$pr" -R "$repo" --json author -q .author.login)
    [ "$author" = "$(gh api user -q .login)" ] || on_ask "PR #$pr was opened by $author"
  fi
fi

if [ -z "$pr" ]; then
  # A merged PR means this branch's work already landed; new work belongs on a fresh branch
  merged=$(gh pr list -R "$repo" --head "$branch" --state merged --json number -q '.[0].number')
  [ -z "$merged" ] || die "PR #$merged for '$branch' already merged; branch fresh from origin/$default"
  if [ -z "${TITLE:-}" ]; then
    [ "$ahead" -eq 1 ] || die "new PR needs --title (branch has $ahead commits)"
    TITLE=$(git log -1 --format=%s)
  fi
  [ -n "${BODY_FILE:-}" ] || die "new PR needs --body-file, written to the repo's PR template"
fi
[ -z "${BODY_FILE:-}" ] || [ -f "$BODY_FILE" ] || die "body file '$BODY_FILE' not found"

say "repo $repo, branch $branch -> $default, $ahead commit(s), head ${sha%"${sha#???????}"}"
say "PR: $([ -n "$pr" ] && echo "#$pr (update)" || echo "new draft"); merge: ${MERGE:-false}"
say "merge policy: $policy ($reason)"
[ -z "${AUTHORIZATION:-}" ] || printf '%s\n' "$AUTHORIZATION" | sed 's/^/[ship] authorization: /'
if [ "${DRY_RUN:-false}" = "true" ]; then
  echo "[DRY RUN] Nothing changed"
  exit 0
fi

# Explicit refspec, so a branch that tracks the default branch can never push onto it
git push -q -u origin "HEAD:refs/heads/$branch" ||
  die "push rejected; if you rewrote history, push with --force-with-lease yourself, then re-run"

if [ -z "$pr" ]; then
  gh pr create -R "$repo" --draft --base "$default" --head "$branch" --title "$TITLE" --body-file "$BODY_FILE" > /dev/null
  pr=$(gh pr list -R "$repo" --head "$branch" --state open --json number -q '.[0].number')
  say "opened draft PR #$pr"
else
  [ -z "${TITLE:-}" ] || gh api -X PATCH "repos/$repo/pulls/$pr" -f title="$TITLE" > /dev/null
  [ -z "${BODY_FILE:-}" ] || gh api -X PATCH "repos/$repo/pulls/$pr" -F body=@"$BODY_FILE" > /dev/null
  say "updated PR #$pr"
fi
url=$(gh pr view "$pr" -R "$repo" --json url -q .url)
say "$url"

# One line per check on the PR head: "<pass|skip|pending|cancel|fail> <name> <url>"; first line is the head sha
checks() {
  gh pr view "$pr" -R "$repo" --json headRefOid,statusCheckRollup --jq '
    .headRefOid, (.statusCheckRollup[] |
      if .__typename == "CheckRun" then
        (if .status != "COMPLETED" then "pending"
         elif .conclusion == "SUCCESS" then "pass"
         elif .conclusion == "CANCELLED" then "cancel"
         elif (.conclusion == "NEUTRAL" or .conclusion == "SKIPPED") then "skip"
         else "fail" end) + " " + .name + " " + (.detailsUrl // "")
      else
        (if .state == "SUCCESS" then "pass"
         elif (.state == "PENDING" or .state == "EXPECTED") then "pending"
         else "fail" end) + " " + .context + " " + (.targetUrl // "")
      end)'
}

deadline=$(($(date +%s) + ${TIMEOUT:-30} * 60))
none_since=$(date +%s)
workflows=$(gh api "repos/$repo/actions/workflows" -q .total_count)
while :; do
  out=$(checks)
  head=$(echo "$out" | head -n 1)
  rows=$(echo "$out" | tail -n +2)
  if [ "$head" = "$sha" ] && [ -n "$rows" ]; then
    if echo "$rows" | grep -q '^fail '; then
      echo "$rows" | grep '^fail ' | while IFS= read -r line; do
        link=${line##* } name=${line% *}
        echo "[ship] failed: ${name#fail } $link"
        case "$link" in */actions/runs/*)
          id=${link#*/actions/runs/}
          echo "[ship]   logs: gh run view ${id%%/*} -R $repo --log-failed" ;;
        esac
      done
      echo "[RED] CI failed on $url; not merging" >&2
      exit 3
    fi
    # A cancelled job is often a runner that never came. Re-run it once, unless a newer run on the
    # branch is going (workflow concurrency cancels older runs, and the newer one decides)
    if echo "$rows" | grep -q '^cancel '; then
      for id in $(echo "$rows" | grep '^cancel ' | sed -n 's|.*/actions/runs/\([0-9]*\).*|\1|p' | sort -u); do
        newer=$(gh run list -R "$repo" --branch "$branch" --json databaseId,status \
          -q "[.[] | select(.databaseId > $id and .status != \"completed\")] | length")
        if [ "$newer" != 0 ]; then
          say "run $id was cancelled, and a newer run on $branch is going; waiting for that"
        elif echo " ${reran:-} " | grep -q " $id "; then
          echo "[RED] run $id was cancelled again after a re-run on $url; not merging" >&2
          exit 3
        else
          gh run rerun "$id" -R "$repo" --failed > /dev/null && reran="${reran:-} $id"
          say "run $id was cancelled; re-ran its failed and cancelled jobs once"
        fi
      done
      greens=0
      [ "$(date +%s)" -lt "$deadline" ] || { echo "[PENDING] CI still running on $url after ${TIMEOUT:-30}m" >&2; exit 4; }
      sleep 15
      continue
    fi
    # Jobs behind `needs:` and late workflows aren't in the rollup yet, so also require every run on
    # the commit to be finished, and the result to hold for two polls in a row
    running=$(gh run list -R "$repo" --commit "$sha" --json status -q '[.[] | select(.status != "completed")] | length')
    if ! echo "$rows" | grep -q '^pending ' && [ "$running" = 0 ]; then
      greens=$((${greens:-0} + 1))
      if [ "$greens" -ge 2 ]; then
        echo "$rows" | grep -q '^pass ' || die "every check was skipped; nothing proves this commit green"
        say "CI green: $(echo "$rows" | grep -c '^pass ') passed"
        break
      fi
    else
      greens=0
    fi
  elif [ "$head" = "$sha" ] && { [ "$workflows" = 0 ] || [ $(($(date +%s) - none_since)) -ge 180 ]; }; then
    # Without --merge a missing CI is worth knowing, not a failure: the PR is open
    [ "${MERGE:-false}" = "true" ] || { echo "[DONE] $url is open; no CI ran on this commit"; exit 0; }
    die "no checks reported on $url$([ "$workflows" = 0 ] && echo " (the repo has no workflows)"); CI can't vouch for this commit"
  fi
  [ "$(date +%s)" -lt "$deadline" ] || { echo "[PENDING] CI still running on $url after ${TIMEOUT:-30}m" >&2; exit 4; }
  sleep 15
done

if [ "${MERGE:-false}" != "true" ]; then
  echo "[DONE] $url is green; left as is (pass --merge to squash-merge)"
  exit 0
fi

if [ "$policy" = on-ask ] && [ -z "${AUTHORIZATION:-}" ]; then
  echo "[WAITING] $url is green, but merging is on-ask: $reason." >&2
  echo "[WAITING] Ask Jahvon. If he authorizes it, re-run with --merge --authorization='<his words>'." >&2
  exit 5
fi

hour=$(TZ=America/New_York date +%H)
if [ "$hour" -ge 23 ] || [ "$hour" -lt 8 ]; then
  echo "[WAITING] quiet hours (23:00-08:00 ET): $url is green; queue the merge for 08:00" >&2
  exit 6
fi

# reviewDecision is empty when nobody reviewed, so split on | to keep empty fields
IFS='|' read -r draft review mergeable base <<EOF
$(gh pr view "$pr" -R "$repo" --json isDraft,reviewDecision,mergeable,baseRefName \
  --jq '[.isDraft, .reviewDecision, .mergeable, .baseRefName] | map(tostring) | join("|")')
EOF
[ "$base" = "$default" ] || die "PR #$pr targets '$base', not $default; merge the PR below it first"
[ "$review" != "CHANGES_REQUESTED" ] || die "PR #$pr has changes requested"
[ "$mergeable" != "CONFLICTING" ] || die "PR #$pr conflicts with $default"

if [ -n "${AUTHORIZATION:-}" ]; then
  # Quote his words in the body, which becomes the squash commit's body; a re-run replaces the section
  body=$(mktemp)
  gh pr view "$pr" -R "$repo" --json body -q .body | awk '/^## Merge authorization$/ { exit } { print }' |
    sed -e :a -e '/^[[:space:]]*$/{$d;N;ba' -e '}' > "$body"
  { printf '\n## Merge authorization\nJahvon authorized this merge (policy: %s, %s):\n\n' "$policy" "$reason"
    printf '%s\n' "$AUTHORIZATION" | sed 's/^/> /'; } >> "$body"
  gh api -X PATCH "repos/$repo/pulls/$pr" -F body=@"$body" > /dev/null
  rm -f "$body"
fi

[ "$draft" = "false" ] || gh pr ready "$pr" -R "$repo" > /dev/null 2>&1 || die "couldn't mark PR #$pr ready"
# The PR's title and body become the squash commit whatever the repo's default, so the
# description, and any quoted authorization, always reach history.
# --match-head-commit: GitHub refuses the merge if anything landed on the branch after CI checked it
msg=$(mktemp)
gh pr view "$pr" -R "$repo" --json body -q .body > "$msg"
gh pr merge "$pr" -R "$repo" --squash --match-head-commit "$sha" \
  --subject "$(gh pr view "$pr" -R "$repo" --json title -q .title) (#$pr)" --body-file "$msg"
rm -f "$msg"
[ "$(gh pr view "$pr" -R "$repo" --json state -q .state)" = "MERGED" ] || die "PR #$pr did not merge"

if [ "$(gh api "repos/$repo" -q .delete_branch_on_merge)" != "true" ]; then
  gh api -X DELETE "repos/$repo/git/refs/heads/$branch" > /dev/null || say "could not delete remote '$branch'"
fi
echo "[DONE] squash-merged $url"
