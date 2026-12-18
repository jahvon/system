#!/usr/bin/env bash
# Print the repos the Dependabot sweep covers, one owner/name per line: every non-fork, non-archived
# repo of dependabot.owners with a commit on its default branch in the last dependabot.active_days,
# plus dependabot.include, minus dependabot.exclude. New repos are picked up on their own.
set -euo pipefail
# flow forces color, which makes gh color its --json output and breaks jq
unset CLICOLOR_FORCE FORCE_COLOR
cfg="$(cd "$(dirname "$0")" && pwd)/coordinator.yaml"
days=$(yq -r '.dependabot.active_days // 90' "$cfg")
since=$(date -u -d "-$days days" +%FT%TZ)
{
  for owner in $(yq -r '.dependabot.owners[]' "$cfg"); do
    # Default-branch commits, not pushedAt: Dependabot's own branch pushes keep dormant repos "pushed"
    gh api graphql -F owner="$owner" -f query='query($owner: String!) {
      repositoryOwner(login: $owner) {
        repositories(first: 100, isFork: false, orderBy: {field: PUSHED_AT, direction: DESC}) {
          nodes { nameWithOwner isArchived defaultBranchRef { target { ... on Commit { committedDate } } } }
        }
      }
    }' | jq -r --arg o "$owner" --arg s "$since" '.data.repositoryOwner.repositories.nodes[]
      | select(.nameWithOwner | startswith($o + "/"))
      | select((.isArchived | not) and (.defaultBranchRef.target.committedDate // "") >= $s)
      | .nameWithOwner'
  done
  yq -r '.dependabot.include[]?' "$cfg"
} | sort -u | grep -vxF -f <(yq -r '.dependabot.exclude[]?' "$cfg"; echo "/") || true
